/* JSON encode/decode по metadata. */
#include "cvnrt_json.h"

#include <stdio.h>
#include <string.h>

const cvn_json_type cvn_json_int = {
  CVN_JSON_INT, NULL, NULL, 0, sizeof(int64_t), _Alignof(int64_t), 0};
const cvn_json_type cvn_json_bool = {
  CVN_JSON_BOOL, NULL, NULL, 0, sizeof(bool), _Alignof(bool), 0};
const cvn_json_type cvn_json_string = {
  CVN_JSON_STRING, NULL, NULL, 0, sizeof(cvn_string),
  _Alignof(cvn_string), 0};

typedef struct {
  char *p;
  int64_t len;
  int64_t cap;
  cvn_allocator a;
} json_sb;

typedef struct {
  void *data;
  int64_t len;
  int64_t cap;
  cvn_allocator alloc;
} json_seq_view;

typedef struct {
  const char *p;
  int64_t len;
  int64_t pos;
  cvn_allocator a;
} json_cur;

static cvn_error je(int32_t code) {
  return cvn_error_make(code);
}

static void sb_free(json_sb *b) {
  if (b->p != NULL && b->cap > 0)
    cvn_seq_free(b->a, b->p, b->cap);
  memset(b, 0, sizeof *b);
}

static cvn_error sb_need(json_sb *b, int64_t extra) {
  int64_t need = b->len + extra + 1;
  cvn_result_ptr r;
  if (need <= b->cap)
    return je(CVN_OK);
  int64_t nc = b->cap == 0 ? 64 : b->cap;
  while (nc < need)
    nc = nc * 2;
  if (b->p == NULL)
    r = cvn_seq_alloc(b->a, nc, 1);
  else
    r = cvn_seq_realloc(b->a, b->p, b->cap, nc, 1);
  if (r.tag != 0u)
    return r.u.err;
  b->p = (char *)r.u.ok;
  b->cap = nc;
  return je(CVN_OK);
}

static cvn_error sb_char(json_sb *b, char c) {
  cvn_error e = sb_need(b, 1);
  if (e.code != 0)
    return e;
  b->p[b->len++] = c;
  return je(CVN_OK);
}

static cvn_error sb_data(json_sb *b, const char *p, int64_t n) {
  cvn_error e = sb_need(b, n);
  if (e.code != 0)
    return e;
  memcpy(b->p + b->len, p, (size_t)n);
  b->len += n;
  return je(CVN_OK);
}

static cvn_error sb_str(json_sb *b, const char *s) {
  return sb_data(b, s, (int64_t)strlen(s));
}

static cvn_error sb_int(json_sb *b, int64_t v) {
  char tmp[32];
  int n = snprintf(tmp, sizeof tmp, "%lld", (long long)v);
  return sb_data(b, tmp, (int64_t)n);
}

static cvn_error sb_take(json_sb *b, cvn_string *out) {
  cvn_error e = sb_need(b, 0);
  if (e.code != 0) {
    sb_free(b);
    return e;
  }
  b->p[b->len] = '\0';
  out->ptr = b->p;
  out->len = b->len;
  out->cap = b->cap;
  out->alloc = b->a;
  memset(b, 0, sizeof *b);
  return je(CVN_OK);
}

static cvn_error enc(json_sb *b, const cvn_json_type *t,
                     const void *v) {
  cvn_error e;
  if (t->kind == CVN_JSON_INT) {
    return sb_int(b, *(const int64_t *)v);
  }
  if (t->kind == CVN_JSON_BOOL) {
    return sb_str(b, *(const bool *)v ? "true" : "false");
  }
  if (t->kind == CVN_JSON_STRING) {
    const cvn_string *s = (const cvn_string *)v;
    int64_t i;
    e = sb_char(b, '"');
    if (e.code != 0)
      return e;
    for (i = 0; i < s->len; i++) {
      unsigned char c = (unsigned char)s->ptr[i];
      if (c == '"' || c == '\\') {
        e = sb_char(b, '\\');
        if (e.code != 0)
          return e;
        e = sb_char(b, (char)c);
        if (e.code != 0)
          return e;
      } else if (c < 0x20u) {
        char tmp[8];
        snprintf(tmp, sizeof tmp, "\\u%04x", (unsigned)c);
        e = sb_data(b, tmp, 6);
        if (e.code != 0)
          return e;
      } else {
        e = sb_char(b, (char)c);
        if (e.code != 0)
          return e;
      }
    }
    return sb_char(b, '"');
  }
  if (t->kind == CVN_JSON_OPTION) {
    const char *base = (const char *)v;
    bool has = *(const bool *)base;
    if (!has)
      return sb_str(b, "null");
    e = enc(b, t->elem, base + t->value_offset);
    return e;
  }
  if (t->kind == CVN_JSON_SEQ) {
    const json_seq_view *s = (const json_seq_view *)v;
    int64_t i;
    e = sb_char(b, '[');
    if (e.code != 0)
      return e;
    for (i = 0; i < s->len; i++) {
      if (i > 0) {
        e = sb_char(b, ',');
        if (e.code != 0)
          return e;
      }
      e = enc(b, t->elem, (const char *)s->data + i * t->elem->size);
      if (e.code != 0)
        return e;
    }
    return sb_char(b, ']');
  }
  if (t->kind == CVN_JSON_OBJECT) {
    const char *base = (const char *)v;
    size_t i;
    e = sb_char(b, '{');
    if (e.code != 0)
      return e;
    for (i = 0; i < t->field_count; i++) {
      if (i > 0) {
        e = sb_char(b, ',');
        if (e.code != 0)
          return e;
      }
      e = sb_char(b, '"');
      if (e.code != 0)
        return e;
      e = sb_str(b, t->fields[i].name);
      if (e.code != 0)
        return e;
      e = sb_str(b, "\":");
      if (e.code != 0)
        return e;
      e = enc(b, t->fields[i].type,
              base + t->fields[i].offset);
      if (e.code != 0)
        return e;
    }
    return sb_char(b, '}');
  }
  return je(CVN_ERR_INVALID);
}

cvn_result_string cvn_json_encode(const cvn_json_type *t,
                                  const void *value, cvn_allocator a) {
  json_sb b;
  cvn_result_string r;
  cvn_error e;
  memset(&b, 0, sizeof b);
  b.a = a;
  memset(&r, 0, sizeof r);
  e = enc(&b, t, value);
  if (e.code != 0) {
    sb_free(&b);
    r.tag = 1u;
    r.u.err = e;
    return r;
  }
  e = sb_take(&b, &r.u.ok);
  if (e.code != 0) {
    r.tag = 1u;
    r.u.err = e;
    return r;
  }
  r.tag = 0u;
  return r;
}

/* ------------------------------------------------------------- decode --- */

static void skip_ws(json_cur *c) {
  while (c->pos < c->len) {
    char ch = c->p[c->pos];
    if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r')
      c->pos++;
    else
      break;
  }
}

static int hex4(json_cur *c, uint32_t *out) {
  uint32_t v = 0;
  int i;
  if (c->pos + 4 > c->len)
    return -1;
  for (i = 0; i < 4; i++) {
    char ch = c->p[c->pos++];
    v <<= 4;
    if (ch >= '0' && ch <= '9')
      v |= (uint32_t)(ch - '0');
    else if (ch >= 'a' && ch <= 'f')
      v |= (uint32_t)(ch - 'a' + 10);
    else if (ch >= 'A' && ch <= 'F')
      v |= (uint32_t)(ch - 'A' + 10);
    else
      return -1;
  }
  *out = v;
  return 0;
}

static int put_utf8(json_sb *b, uint32_t cp) {
  cvn_error e;
  if (cp == 0 || cp > 0x10FFFFu || (cp >= 0xD800u && cp <= 0xDFFFu))
    return -1;
  if (cp <= 0x7Fu) {
    e = sb_char(b, (char)cp);
  } else if (cp <= 0x7FFu) {
    e = sb_char(b, (char)(0xC0u | (cp >> 6)));
    if (e.code == 0)
      e = sb_char(b, (char)(0x80u | (cp & 0x3Fu)));
  } else if (cp <= 0xFFFFu) {
    e = sb_char(b, (char)(0xE0u | (cp >> 12)));
    if (e.code == 0)
      e = sb_char(b, (char)(0x80u | ((cp >> 6) & 0x3Fu)));
    if (e.code == 0)
      e = sb_char(b, (char)(0x80u | (cp & 0x3Fu)));
  } else {
    e = sb_char(b, (char)(0xF0u | (cp >> 18)));
    if (e.code == 0)
      e = sb_char(b, (char)(0x80u | ((cp >> 12) & 0x3Fu)));
    if (e.code == 0)
      e = sb_char(b, (char)(0x80u | ((cp >> 6) & 0x3Fu)));
    if (e.code == 0)
      e = sb_char(b, (char)(0x80u | (cp & 0x3Fu)));
  }
  return e.code == 0 ? 0 : -2;
}

static cvn_error parse_string(json_cur *c, cvn_string *out) {
  json_sb b;
  cvn_error e;
  memset(&b, 0, sizeof b);
  b.a = c->a;
  if (c->pos >= c->len || c->p[c->pos] != '"')
    return je(CVN_ERR_INVALID);
  c->pos++;
  while (c->pos < c->len) {
    char ch = c->p[c->pos++];
    if (ch == '"') {
      e = sb_take(&b, out);
      return e;
    }
    if ((unsigned char)ch < 0x20u) {
      sb_free(&b);
      return je(CVN_ERR_INVALID);
    }
    if (ch != '\\') {
      e = sb_char(&b, ch);
      if (e.code != 0) {
        sb_free(&b);
        return e;
      }
      continue;
    }
    if (c->pos >= c->len) {
      sb_free(&b);
      return je(CVN_ERR_INVALID);
    }
    ch = c->p[c->pos++];
    if (ch == '"' || ch == '\\' || ch == '/') {
      e = sb_char(&b, ch);
    } else if (ch == 'b') {
      e = sb_char(&b, '\b');
    } else if (ch == 'f') {
      e = sb_char(&b, '\f');
    } else if (ch == 'n') {
      e = sb_char(&b, '\n');
    } else if (ch == 'r') {
      e = sb_char(&b, '\r');
    } else if (ch == 't') {
      e = sb_char(&b, '\t');
    } else if (ch == 'u') {
      uint32_t cp;
      if (hex4(c, &cp) != 0) {
        sb_free(&b);
        return je(CVN_ERR_INVALID);
      }
      if (cp >= 0xD800u && cp <= 0xDBFFu) {
        uint32_t lo;
        if (c->pos + 2 > c->len || c->p[c->pos] != '\\' ||
            c->p[c->pos + 1] != 'u') {
          sb_free(&b);
          return je(CVN_ERR_INVALID);
        }
        c->pos += 2;
        if (hex4(c, &lo) != 0 || lo < 0xDC00u || lo > 0xDFFFu) {
          sb_free(&b);
          return je(CVN_ERR_INVALID);
        }
        cp = 0x10000u + ((cp - 0xD800u) << 10) + (lo - 0xDC00u);
      }
      if (put_utf8(&b, cp) != 0) {
        sb_free(&b);
        return je(CVN_ERR_INVALID);
      }
      continue;
    } else {
      sb_free(&b);
      return je(CVN_ERR_INVALID);
    }
    if (e.code != 0) {
      sb_free(&b);
      return e;
    }
  }
  sb_free(&b);
  return je(CVN_ERR_INVALID);
}

static cvn_error parse_int(json_cur *c, int64_t *out) {
  int neg = 0;
  int64_t v = 0;
  int digits = 0;
  if (c->pos < c->len && c->p[c->pos] == '-') {
    neg = 1;
    c->pos++;
  }
  while (c->pos < c->len) {
    char ch = c->p[c->pos];
    if (ch < '0' || ch > '9')
      break;
    if (v > (INT64_MAX - (ch - '0')) / 10)
      return je(CVN_ERR_INVALID);
    v = v * 10 + (ch - '0');
    c->pos++;
    digits++;
  }
  if (digits == 0)
    return je(CVN_ERR_INVALID);
  *out = neg ? -v : v;
  return je(CVN_OK);
}

static cvn_error skip_value(json_cur *c);

static cvn_error parse_value(json_cur *c, const cvn_json_type *t,
                             void *out);

static cvn_error parse_object(json_cur *c, const cvn_json_type *t,
                              void *out) {
  char *base = (char *)out;
  if (c->pos >= c->len || c->p[c->pos] != '{')
    return je(CVN_ERR_INVALID);
  c->pos++;
  skip_ws(c);
  if (c->pos < c->len && c->p[c->pos] == '}') {
    c->pos++;
    return je(CVN_OK);
  }
  while (c->pos < c->len) {
    cvn_string key;
    cvn_error e;
    size_t i;
    const cvn_json_field *fld = NULL;
    memset(&key, 0, sizeof key);
    e = parse_string(c, &key);
    if (e.code != 0)
      return e;
    skip_ws(c);
    if (c->pos >= c->len || c->p[c->pos] != ':') {
      cvn_str_destroy(&key);
      return je(CVN_ERR_INVALID);
    }
    c->pos++;
    skip_ws(c);
    for (i = 0; i < t->field_count; i++) {
      if (strlen(t->fields[i].name) == (size_t)key.len &&
          memcmp(t->fields[i].name, key.ptr, (size_t)key.len) == 0) {
        fld = &t->fields[i];
        break;
      }
    }
    cvn_str_destroy(&key);
    if (fld != NULL) {
      cvn_json_free(fld->type, base + fld->offset);
      e = parse_value(c, fld->type, base + fld->offset);
      if (e.code != 0)
        return e;
    } else {
      e = skip_value(c);
      if (e.code != 0)
        return e;
    }
    skip_ws(c);
    if (c->pos < c->len && c->p[c->pos] == ',') {
      c->pos++;
      skip_ws(c);
      continue;
    }
    if (c->pos < c->len && c->p[c->pos] == '}') {
      c->pos++;
      return je(CVN_OK);
    }
    return je(CVN_ERR_INVALID);
  }
  return je(CVN_ERR_INVALID);
}

static cvn_error parse_seq(json_cur *c, const cvn_json_type *t,
                           void *out) {
  json_seq_view *s = (json_seq_view *)out;
  if (c->pos >= c->len || c->p[c->pos] != '[')
    return je(CVN_ERR_INVALID);
  c->pos++;
  skip_ws(c);
  memset(s, 0, sizeof *s);
  s->alloc = c->a;
  if (c->pos < c->len && c->p[c->pos] == ']') {
    c->pos++;
    return je(CVN_OK);
  }
  while (c->pos < c->len) {
    cvn_error e;
    if (s->len == s->cap) {
      int64_t nc = s->cap == 0 ? 4 : s->cap * 2;
      cvn_result_ptr r = cvn_seq_realloc(
          s->alloc, s->data, s->cap * t->elem->size,
          nc * t->elem->size, t->elem->align);
      if (r.tag != 0u) {
        return r.u.err;
      }
      s->data = r.u.ok;
      s->cap = nc;
    }
    memset((char *)s->data + s->len * t->elem->size, 0,
           t->elem->size);
    e = parse_value(c, t->elem,
                    (char *)s->data + s->len * t->elem->size);
    if (e.code != 0)
      return e;
    s->len++;
    skip_ws(c);
    if (c->pos < c->len && c->p[c->pos] == ',') {
      c->pos++;
      skip_ws(c);
      continue;
    }
    if (c->pos < c->len && c->p[c->pos] == ']') {
      c->pos++;
      return je(CVN_OK);
    }
    return je(CVN_ERR_INVALID);
  }
  return je(CVN_ERR_INVALID);
}

static cvn_error parse_value(json_cur *c, const cvn_json_type *t,
                             void *out) {
  skip_ws(c);
  if (t->kind == CVN_JSON_OBJECT)
    return parse_object(c, t, out);
  if (t->kind == CVN_JSON_SEQ)
    return parse_seq(c, t, out);
  if (t->kind == CVN_JSON_OPTION) {
    *(bool *)out = false;
    if (c->pos + 4 <= c->len &&
        memcmp(c->p + c->pos, "null", 4) == 0) {
      c->pos += 4;
      return je(CVN_OK);
    }
    *(bool *)out = true;
    return parse_value(c, t->elem, (char *)out + t->value_offset);
  }
  if (t->kind == CVN_JSON_INT)
    return parse_int(c, (int64_t *)out);
  if (t->kind == CVN_JSON_BOOL) {
    if (c->pos + 4 <= c->len &&
        memcmp(c->p + c->pos, "true", 4) == 0) {
      *(bool *)out = true;
      c->pos += 4;
      return je(CVN_OK);
    }
    if (c->pos + 5 <= c->len &&
        memcmp(c->p + c->pos, "false", 5) == 0) {
      *(bool *)out = false;
      c->pos += 5;
      return je(CVN_OK);
    }
    return je(CVN_ERR_INVALID);
  }
  if (t->kind == CVN_JSON_STRING)
    return parse_string(c, (cvn_string *)out);
  return je(CVN_ERR_INVALID);
}

static cvn_error skip_value(json_cur *c) {
  int depth = 0;
  skip_ws(c);
  if (c->pos >= c->len)
    return je(CVN_ERR_INVALID);
  if (c->p[c->pos] == '"') {
    cvn_string tmp;
    cvn_error e;
    memset(&tmp, 0, sizeof tmp);
    e = parse_string(c, &tmp);
    if (e.code == 0)
      cvn_str_destroy(&tmp);
    return e;
  }
  if (c->p[c->pos] == '{' || c->p[c->pos] == '[') {
    char open = c->p[c->pos];
    char close = open == '{' ? '}' : ']';
    c->pos++;
    depth = 1;
    while (c->pos < c->len) {
      char ch = c->p[c->pos];
      if (ch == '"') {
        cvn_string tmp;
        cvn_error e;
        memset(&tmp, 0, sizeof tmp);
        e = parse_string(c, &tmp);
        if (e.code == 0)
          cvn_str_destroy(&tmp);
        if (e.code != 0)
          return e;
        continue;
      }
      c->pos++;
      if (ch == open)
        depth++;
      else if (ch == close) {
        depth--;
        if (depth == 0)
          return je(CVN_OK);
      }
    }
    return je(CVN_ERR_INVALID);
  }
  while (c->pos < c->len) {
    char ch = c->p[c->pos];
    if (ch == ',' || ch == '}' || ch == ']')
      return je(CVN_OK);
    c->pos++;
  }
  return je(CVN_OK);
}

static void free_value(const cvn_json_type *t, void *v) {
  if (t->kind == CVN_JSON_STRING) {
    cvn_str_destroy((cvn_string *)v);
    return;
  }
  if (t->kind == CVN_JSON_OPTION) {
    bool has = *(bool *)v;
    if (has)
      free_value(t->elem, (char *)v + t->value_offset);
    *(bool *)v = false;
    return;
  }
  if (t->kind == CVN_JSON_SEQ) {
    json_seq_view *s = (json_seq_view *)v;
    int64_t i;
    for (i = 0; i < s->len; i++)
      free_value(t->elem, (char *)s->data + i * t->elem->size);
    cvn_seq_free(s->alloc, s->data, s->cap * t->elem->size);
    memset(s, 0, sizeof *s);
    return;
  }
  if (t->kind == CVN_JSON_OBJECT) {
    size_t i;
    for (i = 0; i < t->field_count; i++)
      free_value(t->fields[i].type,
                 (char *)v + t->fields[i].offset);
  }
}

void cvn_json_free(const cvn_json_type *t, void *value) {
  if (t != NULL && value != NULL)
    free_value(t, value);
}

cvn_error cvn_json_decode(const cvn_json_type *t, const char *data,
                          int64_t len, cvn_allocator a, void *out) {
  json_cur c;
  cvn_error e;
  memset(out, 0, t->size);
  c.p = data;
  c.len = len;
  c.pos = 0;
  c.a = a;
  e = parse_value(&c, t, out);
  if (e.code == 0) {
    skip_ws(&c);
    if (c.pos != c.len)
      e = je(CVN_ERR_INVALID);
  }
  if (e.code != 0) {
    free_value(t, out);
    memset(out, 0, t->size);
  }
  return e;
}
