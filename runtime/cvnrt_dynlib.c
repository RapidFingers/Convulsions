/* Динамический загрузчик Convulsions: LoadLibrary/dlopen + ленивый кэш
 * библиотек и символов для {.dynlib.}.
 *
 * Две независимые части:
 *   - публичный API (cvn_dynlib_open/symbol/close/error) — независимые
 *     handle, ошибки как NULL + текст в thread-local буфере;
 *   - поддержка сгенерированного кода (cvn_dynlib_proc/fail) — кэш
 *     «имя библиотеки -> handle» на весь процесс и атомарные слоты символов.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_dynlib.h"
#include "cvnrt_panic.h"
#ifdef _WIN32
#include "cvnrt_thread_tls.h"
#endif

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif

#define CVN_DYNLIB_ERR_MAX 512
#define CVN_DYNLIB_PATH_MAX 1024
#define CVN_DYNLIB_TRIED_MAX 640

/* thread-local: последняя ошибка и подробность от платформенного слоя.
   Разделены, чтобы при композиции сообщения не перезаписывать источник.
   На Windows — блок в TLS-слое (cvnrt_thread_tls.c), на POSIX — _Thread_local. */
typedef struct cvn_dynlib_tls {
  char err[CVN_DYNLIB_ERR_MAX];
  char detail[CVN_DYNLIB_ERR_MAX];
} cvn_dynlib_tls;

static cvn_dynlib_tls *dynlib_tls(void) {
#ifdef _WIN32
  return (cvn_dynlib_tls *)cvn_thread_tls_get(CVN_TLS_SLOT_DYNLIB,
                                         sizeof(cvn_dynlib_tls));
#else
  static _Thread_local cvn_dynlib_tls t;
  return &t;
#endif
}

struct cvn_dynlib {
  void *handle;
  char *name;                /* скопированное имя для сообщений */
  struct cvn_dynlib *next;   /* только в кэше {.dynlib.} */
};

static void set_error(const char *fmt, ...) {
  cvn_dynlib_tls *t = dynlib_tls();
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(t->err, sizeof t->err, fmt, ap);
  va_end(ap);
}

static void set_detail(const char *fmt, ...) {
  cvn_dynlib_tls *t = dynlib_tls();
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(t->detail, sizeof t->detail, fmt, ap);
  va_end(ap);
}

/* --------------------------------------------------------- кандидаты имён */

static int has_path_or_ext(const char *name) {
  return strchr(name, '/') != NULL || strchr(name, '\\') != NULL ||
         strchr(name, '.') != NULL;
}

static int candidate_count(void) {
#ifdef _WIN32
  return 2;
#else
  return 3;
#endif
}

static int candidate_path(int idx, const char *name, char *out, size_t cap) {
  int n;
#ifdef _WIN32
  if (idx == 0)
    n = snprintf(out, cap, "%s.dll", name);
  else
    n = snprintf(out, cap, "%s", name);
#elif defined(__APPLE__)
  if (idx == 0)
    n = snprintf(out, cap, "lib%s.dylib", name);
  else if (idx == 1)
    n = snprintf(out, cap, "lib%s.so", name);
  else
    n = snprintf(out, cap, "%s", name);
#else
  if (idx == 0)
    n = snprintf(out, cap, "lib%s.so", name);
  else if (idx == 1)
    n = snprintf(out, cap, "lib%s.so.0", name);
  else
    n = snprintf(out, cap, "%s", name);
#endif
  return n >= 0 && (size_t)n < cap;
}

static void add_tried(char *tried, size_t cap, const char *path) {
  size_t used = strlen(tried);
  if (used >= cap - 1)
    return;
  if (used > 0) {
    if (used + 3 > cap)
      return;
    tried[used++] = ',';
    tried[used++] = ' ';
    tried[used] = '\0';
  }
  snprintf(tried + used, cap - used, "%s", path);
}

/* ------------------------------------------------------ платформенный слой */

#ifdef _WIN32
_Static_assert(sizeof(FARPROC) == sizeof(void *),
               "FARPROC must fit into void *");

static wchar_t *to_wide(const char *s) {
  int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
  wchar_t *w;
  if (n <= 0)
    return NULL;
  w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
  if (w == NULL)
    return NULL;
  if (MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n) <= 0) {
    free(w);
    return NULL;
  }
  return w;
}

static void *platform_load(const char *path) {
  wchar_t *w = to_wide(path);
  HMODULE h;
  DWORD err;
  dynlib_tls()->detail[0] = '\0';
  if (w == NULL) {
    set_detail("invalid UTF-8 path");
    return NULL;
  }
  h = LoadLibraryW(w);
  err = h == NULL ? GetLastError() : 0;
  free(w);
  if (h == NULL)
    set_detail("LoadLibraryW failed (error %lu)", (unsigned long)err);
  return (void *)h;
}

static void platform_unload(void *h) {
  if (h != NULL)
    FreeLibrary((HMODULE)h);
}

static void *platform_symbol(void *h, const char *name) {
  FARPROC p;
  void *out = NULL;
  dynlib_tls()->detail[0] = '\0';
  p = GetProcAddress((HMODULE)h, name);
  if (p == NULL) {
    set_detail("GetProcAddress(\"%s\") failed (error %lu)", name,
               (unsigned long)GetLastError());
    return NULL;
  }
  /* Преобразование «указатель на функцию -> void *»: копируем представление,
     без нестандартных кастов (x64: размеры совпадают). */
  memcpy(&out, &p, sizeof out);
  return out;
}
#else
static void *platform_load(const char *path) {
  void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  dynlib_tls()->detail[0] = '\0';
  if (h == NULL) {
    const char *e = dlerror();
    set_detail("%s", e != NULL ? e : "unknown dlopen error");
  }
  return h;
}

static void platform_unload(void *h) {
  if (h != NULL)
    dlclose(h);
}

static void *platform_symbol(void *h, const char *name) {
  const char *e;
  void *p;
  dynlib_tls()->detail[0] = '\0';
  dlerror();
  p = dlsym(h, name);
  if (p == NULL) {
    e = dlerror();
    if (e != NULL)
      set_detail("%s", e);
  }
  return p;
}
#endif

/* -------------------------------------------------------- загрузка по имени */

static void *try_open(const char *name, char *tried, size_t tried_cap) {
  char path[CVN_DYNLIB_PATH_MAX];
  int i;
  void *h;

  if (has_path_or_ext(name)) {
    add_tried(tried, tried_cap, name);
    return platform_load(name);
  }
  for (i = 0; i < candidate_count(); i++) {
    if (!candidate_path(i, name, path, sizeof path)) {
      set_detail("library name is too long");
      return NULL;
    }
    add_tried(tried, tried_cap, path);
    h = platform_load(path);
    if (h != NULL)
      return h;
  }
  return NULL;
}

static struct cvn_dynlib *new_entry(const char *name, void *handle) {
  size_t n = strlen(name) + 1;
  struct cvn_dynlib *e = (struct cvn_dynlib *)malloc(sizeof *e);
  if (e == NULL)
    return NULL;
  e->name = (char *)malloc(n);
  if (e->name == NULL) {
    free(e);
    return NULL;
  }
  memcpy(e->name, name, n);
  e->handle = handle;
  e->next = NULL;
  return e;
}

static struct cvn_dynlib *open_entry(const char *name) {
  char tried[CVN_DYNLIB_TRIED_MAX];
  struct cvn_dynlib *e;
  cvn_dynlib_tls *t = dynlib_tls();
  void *h;

  tried[0] = '\0';
  h = try_open(name, tried, sizeof tried);
  if (h == NULL) {
    set_error("cannot load dynamic library '%s' (tried: %s): %s", name, tried,
              t->detail[0] != '\0' ? t->detail : "not found");
    return NULL;
  }
  e = new_entry(name, h);
  if (e == NULL) {
    platform_unload(h);
    set_error("out of memory while loading dynamic library '%s'", name);
    return NULL;
  }
  return e;
}

/* ------------------------------------------------------------- публичный API */

cvn_dynlib *cvn_dynlib_open(const char *name) {
  if (name == NULL || name[0] == '\0') {
    set_error("dynamic library: empty name");
    return NULL;
  }
  return open_entry(name);
}

void *cvn_dynlib_symbol(cvn_dynlib *lib, const char *name) {
  void *p;
  char detail[CVN_DYNLIB_ERR_MAX];
  cvn_dynlib_tls *t = dynlib_tls();

  if (lib == NULL || lib->handle == NULL) {
    set_error("dynamic library: invalid handle");
    return NULL;
  }
  if (name == NULL || name[0] == '\0') {
    set_error("dynamic library '%s': empty symbol name", lib->name);
    return NULL;
  }
  p = platform_symbol(lib->handle, name);
  if (p == NULL) {
    memcpy(detail, t->detail, sizeof detail);
    set_error("dynamic library '%s': symbol '%s' not found%s%s", lib->name,
              name, detail[0] != '\0' ? ": " : "", detail);
  }
  return p;
}

void cvn_dynlib_close(cvn_dynlib *lib) {
  if (lib == NULL)
    return;
  if (lib->handle != NULL)
    platform_unload(lib->handle);
  free(lib->name);
  free(lib);
}

const char *cvn_dynlib_error(void) { return dynlib_tls()->err; }

/* ---------------------------------------------- поддержка сгенерированного кода */

static atomic_flag g_cache_lock = ATOMIC_FLAG_INIT;
static struct cvn_dynlib *g_cached;

static void cache_lock(void) {
  while (atomic_flag_test_and_set_explicit(&g_cache_lock,
                                           memory_order_acquire)) {
    /* Короткая критическая секция: только загрузка/резолв. */
  }
}

static void cache_unlock(void) {
  atomic_flag_clear_explicit(&g_cache_lock, memory_order_release);
}

static struct cvn_dynlib *cache_find(const char *name) {
  struct cvn_dynlib *e;
  for (e = g_cached; e != NULL; e = e->next) {
    if (strcmp(e->name, name) == 0)
      return e;
  }
  return NULL;
}

void *cvn_dynlib_proc(_Atomic(void *) *slot, const char *lib, const char *sym) {
  struct cvn_dynlib *e;
  void *p;

  if (slot == NULL || lib == NULL || sym == NULL || lib[0] == '\0' ||
      sym[0] == '\0') {
    set_error("dynamic library: invalid argument");
    return NULL;
  }
  p = atomic_load_explicit(slot, memory_order_acquire);
  if (p != NULL)
    return p;

  cache_lock();
  p = atomic_load_explicit(slot, memory_order_acquire);
  if (p == NULL) {
    e = cache_find(lib);
    if (e == NULL) {
      e = open_entry(lib);
      if (e != NULL) {
        e->next = g_cached;
        g_cached = e;
      }
    }
    if (e != NULL) {
      char detail[CVN_DYNLIB_ERR_MAX];
      cvn_dynlib_tls *t = dynlib_tls();
      p = platform_symbol(e->handle, sym);
      if (p == NULL) {
        memcpy(detail, t->detail, sizeof detail);
        set_error("dynamic library '%s': symbol '%s' not found%s%s", lib, sym,
                  detail[0] != '\0' ? ": " : "", detail);
      } else {
        atomic_store_explicit(slot, p, memory_order_release);
      }
    }
  }
  cache_unlock();
  return p;
}

CVN_NORETURN void cvn_dynlib_fail(const char *lib, const char *sym) {
  char msg[CVN_DYNLIB_ERR_MAX + 64];
  cvn_dynlib_tls *t = dynlib_tls();
  if (t->err[0] != '\0')
    snprintf(msg, sizeof msg, "%s", t->err);
  else
    snprintf(msg, sizeof msg,
             "dynamic library '%s': symbol '%s' is unavailable",
             lib != NULL ? lib : "?", sym != NULL ? sym : "?");
  cvn_panic_cstr(msg);
}
