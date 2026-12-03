/* Файловая система: каталоги, метаданные, перемещение, path-хелперы.
 *
 * Синхронный слой поверх wide-API на Windows и POSIX-вызовов на остальных.
 * Состояние каталога собирается в память, сортируется по имени и отдаётся
 * через cvn_fs_dir_next. Ошибки — обычные cvn_error: IO с OS-кодом в payload.
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif

#include "cvnrt_fs.h"
#include "cvnrt_internal.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <wchar.h>
#else
#include <dirent.h>
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#define CVN_FS_PATH_CHARS 1024

#define CVN_FS_KIND_FILE 1
#define CVN_FS_KIND_DIR 2
#define CVN_FS_KIND_LINK 3
#define CVN_FS_KIND_OTHER 4

typedef struct {
  cvn_string name;
  int64_t kind;
  int64_t size;
} fs_dir_ent;

typedef struct {
  cvn_allocator a;
  fs_dir_ent *ents;
  int64_t count;
  int64_t cap;
  int64_t index;
} fs_dir_state;

typedef struct {
  int64_t kind;
  int64_t size;
  int64_t mtime;
} fs_stat;

static cvn_result_ptr fs_ptr_ok(void *p) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = p;
  return r;
}

static cvn_result_ptr fs_ptr_err(cvn_error e) {
  cvn_result_ptr r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = e;
  return r;
}

static cvn_result_i64 fs_i64_ok(int64_t v) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 0u;
  r.u.ok = v;
  return r;
}

static cvn_result_i64 fs_i64_err(cvn_error e) {
  cvn_result_i64 r;
  memset(&r, 0, sizeof r);
  r.tag = 1u;
  r.u.err = e;
  return r;
}

static cvn_string fs_lit(const char *s) {
  cvn_string r;
  memset(&r, 0, sizeof r);
  r.ptr = (char *)s;
  r.len = (int64_t)strlen(s);
  r.cap = r.len + 1;
  return r;
}

static int fs_is_sep(char c) {
#ifdef _WIN32
  return c == '/' || c == '\\';
#else
  return c == '/';
#endif
}

#ifdef _WIN32
static int fs_is_drive_letter(char c) {
  return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
}
#endif

static int fs_path_ok(cvn_string p) {
  int64_t i;
  if (p.ptr == NULL || p.len <= 0 || p.len >= CVN_FS_PATH_CHARS)
    return 0;
  for (i = 0; i < p.len; i++)
    if (p.ptr[i] == '\0')
      return 0;
  return 1;
}

/* Копия пути с обрезанными хвостовыми разделителями (корень не режем). */
static int fs_copy_path(cvn_string p, char *out, int64_t *len_out) {
  int64_t n;
  if (!fs_path_ok(p))
    return 0;
  memcpy(out, p.ptr, (size_t)p.len);
  n = p.len;
  while (n > 1 && fs_is_sep(out[n - 1])) {
#ifdef _WIN32
    if (n == 3 && out[1] == ':')
      break;
#endif
    n--;
  }
  out[n] = '\0';
  *len_out = n;
  return 1;
}

/* ------------------------------------------------------------ состояние --- */

static int fs_dir_grow(fs_dir_state *d, cvn_error *err) {
  int64_t nc = d->cap == 0 ? 8 : d->cap * 2;
  cvn_result_ptr r = cvn_alloc_aligned(d->a, nc * (int64_t)sizeof(fs_dir_ent),
                                       8);
  if (r.tag != 0u) {
    *err = r.u.err;
    return 0;
  }
  if (d->ents != NULL) {
    memcpy(r.u.ok, d->ents,
           (size_t)(d->count * (int64_t)sizeof(fs_dir_ent)));
    cvn_free_bytes(d->a, d->ents,
                   d->cap * (int64_t)sizeof(fs_dir_ent));
  }
  d->ents = (fs_dir_ent *)r.u.ok;
  d->cap = nc;
  return 1;
}

static int fs_dir_append(fs_dir_state *d, const char *name, int64_t n,
                         int64_t kind, int64_t size, cvn_error *err) {
  cvn_result_string r;
  if (d->count == d->cap && !fs_dir_grow(d, err))
    return 0;
  r = cvn_str_from_bytes_len(d->a, name, n);
  if (r.tag != 0u) {
    *err = r.u.err;
    return 0;
  }
  d->ents[d->count].name = r.u.ok;
  d->ents[d->count].kind = kind;
  d->ents[d->count].size = size;
  d->count++;
  return 1;
}

static void fs_dir_free_internal(fs_dir_state *d) {
  int64_t i;
  cvn_allocator a;
  if (d == NULL)
    return;
  a = d->a;
  for (i = 0; i < d->count; i++)
    cvn_str_destroy(&d->ents[i].name);
  if (d->ents != NULL)
    cvn_free_bytes(a, d->ents, d->cap * (int64_t)sizeof(fs_dir_ent));
  cvn_free_bytes(a, d, (int64_t)sizeof *d);
}

static int fs_ent_cmp(const void *pa, const void *pb) {
  const fs_dir_ent *a = (const fs_dir_ent *)pa;
  const fs_dir_ent *b = (const fs_dir_ent *)pb;
  int64_t n = a->name.len < b->name.len ? a->name.len : b->name.len;
  int c = memcmp(a->name.ptr, b->name.ptr, (size_t)n);
  if (c != 0)
    return c;
  if (a->name.len < b->name.len)
    return -1;
  if (a->name.len > b->name.len)
    return 1;
  return 0;
}

/* ------------------------------------------------------------- Windows --- */

#ifdef _WIN32

static int fs_is_sep_w(wchar_t c) {
  return c == L'/' || c == L'\\';
}

static int fs_to_wide(const char *p, int64_t n, wchar_t *out, size_t cap) {
  int got;
  if (n <= 0 || (size_t)n >= cap)
    return 0;
  got = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, p, (int)n, out,
                            (int)cap - 1);
  if (got <= 0)
    return 0;
  out[got] = L'\0';
  return 1;
}

static int fs_mkdir_one_w(const wchar_t *p, int allow_existing,
                          cvn_error *err) {
  DWORD e;
  DWORD attrs;
  if (CreateDirectoryW(p, NULL))
    return 1;
  e = GetLastError();
  if (allow_existing && e == ERROR_ALREADY_EXISTS) {
    attrs = GetFileAttributesW(p);
    if (attrs != INVALID_FILE_ATTRIBUTES &&
        (attrs & FILE_ATTRIBUTE_DIRECTORY))
      return 1;
  }
  *err = make_error(CVN_ERR_IO, (uintptr_t)e);
  return 0;
}

static int fs_mkdir_impl(char *path, int64_t len, int recursive,
                         cvn_error *err) {
  wchar_t wpath[CVN_FS_PATH_CHARS];
  wchar_t buf[CVN_FS_PATH_CHARS];
  int64_t i;
  int64_t start = 0;
  int64_t wlen;

  if (!fs_to_wide(path, len, wpath, CVN_FS_PATH_CHARS)) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  if (!recursive)
    return fs_mkdir_one_w(wpath, 0, err);

  wlen = (int64_t)wcslen(wpath);
  memcpy(buf, wpath, (size_t)(wlen + 1) * sizeof(wchar_t));
  if (wlen >= 2 && buf[1] == L':') {
    if (wlen == 2 || !fs_is_sep_w(buf[2])) {
      *err = make_error(CVN_ERR_INVALID, 0);
      return 0;
    }
    start = 3;
  } else if (wlen >= 2 && fs_is_sep_w(buf[0]) && fs_is_sep_w(buf[1])) {
    int64_t server_end = 2;
    while (server_end < wlen && !fs_is_sep_w(buf[server_end]))
      server_end++;
    if (server_end >= wlen) {
      start = wlen;
    } else {
      int64_t share_end = server_end + 1;
      while (share_end < wlen && !fs_is_sep_w(buf[share_end]))
        share_end++;
      start = share_end;
    }
  }

  for (i = start; i < wlen; i++) {
    if (fs_is_sep_w(buf[i])) {
      wchar_t saved;
      if (i == start)
        continue;
      saved = buf[i];
      buf[i] = L'\0';
      if (buf[0] != L'\0' && !fs_mkdir_one_w(buf, 1, err))
        return 0;
      buf[i] = saved;
    }
  }
  return fs_mkdir_one_w(buf, 1, err);
}

static int fs_rmdir_impl(const char *path, int64_t len, cvn_error *err) {
  wchar_t wpath[CVN_FS_PATH_CHARS];
  if (!fs_to_wide(path, len, wpath, CVN_FS_PATH_CHARS)) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  if (!RemoveDirectoryW(wpath)) {
    *err = make_error(CVN_ERR_IO, (uintptr_t)GetLastError());
    return 0;
  }
  return 1;
}

static int fs_remove_impl(const char *path, int64_t len, cvn_error *err) {
  wchar_t wpath[CVN_FS_PATH_CHARS];
  DWORD e;
  DWORD attrs;
  if (!fs_to_wide(path, len, wpath, CVN_FS_PATH_CHARS)) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  if (DeleteFileW(wpath))
    return 1;
  e = GetLastError();
  attrs = GetFileAttributesW(wpath);
  if (attrs != INVALID_FILE_ATTRIBUTES) {
    if ((attrs & FILE_ATTRIBUTE_DIRECTORY) &&
        (attrs & FILE_ATTRIBUTE_REPARSE_POINT)) {
      if (RemoveDirectoryW(wpath))
        return 1;
      e = GetLastError();
    } else if (attrs & FILE_ATTRIBUTE_READONLY) {
      if (SetFileAttributesW(wpath, attrs & ~FILE_ATTRIBUTE_READONLY)) {
        if (DeleteFileW(wpath))
          return 1;
        e = GetLastError();
      } else {
        e = GetLastError();
      }
    }
  }
  *err = make_error(CVN_ERR_IO, (uintptr_t)e);
  return 0;
}

static int fs_move_impl(const char *src, int64_t slen, const char *dst,
                        int64_t dlen, cvn_error *err) {
  wchar_t wsrc[CVN_FS_PATH_CHARS];
  wchar_t wdst[CVN_FS_PATH_CHARS];
  if (!fs_to_wide(src, slen, wsrc, CVN_FS_PATH_CHARS) ||
      !fs_to_wide(dst, dlen, wdst, CVN_FS_PATH_CHARS)) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  if (!MoveFileExW(wsrc, wdst, 0)) {
    *err = make_error(CVN_ERR_IO, (uintptr_t)GetLastError());
    return 0;
  }
  return 1;
}

static int64_t fs_filetime_unix(FILETIME ft) {
  ULARGE_INTEGER u;
  u.LowPart = ft.dwLowDateTime;
  u.HighPart = ft.dwHighDateTime;
  if (u.QuadPart < 116444736000000000ULL)
    return 0;
  return (int64_t)((u.QuadPart - 116444736000000000ULL) / 10000000ULL);
}

static int fs_stat_impl(const char *path, int64_t len, bool follow,
                        fs_stat *out, cvn_error *err) {
  wchar_t wpath[CVN_FS_PATH_CHARS];
  if (!fs_to_wide(path, len, wpath, CVN_FS_PATH_CHARS)) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  if (follow) {
    HANDLE h;
    BY_HANDLE_FILE_INFORMATION info;
    DWORD attrs;
    h = CreateFileW(wpath, FILE_READ_ATTRIBUTES,
                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                    NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (h == INVALID_HANDLE_VALUE) {
      *err = make_error(CVN_ERR_IO, (uintptr_t)GetLastError());
      return 0;
    }
    if (!GetFileInformationByHandle(h, &info)) {
      DWORD e = GetLastError();
      CloseHandle(h);
      *err = make_error(CVN_ERR_IO, (uintptr_t)e);
      return 0;
    }
    CloseHandle(h);
    attrs = info.dwFileAttributes;
    if (attrs & FILE_ATTRIBUTE_REPARSE_POINT)
      out->kind = CVN_FS_KIND_LINK;
    else if (attrs & FILE_ATTRIBUTE_DIRECTORY)
      out->kind = CVN_FS_KIND_DIR;
    else
      out->kind = CVN_FS_KIND_FILE;
    out->size = out->kind == CVN_FS_KIND_FILE
                    ? (((int64_t)info.nFileSizeHigh << 32) |
                       (int64_t)info.nFileSizeLow)
                    : 0;
    out->mtime = fs_filetime_unix(info.ftLastWriteTime);
    return 1;
  } else {
    WIN32_FILE_ATTRIBUTE_DATA data;
    if (!GetFileAttributesExW(wpath, GetFileExInfoStandard, &data)) {
      *err = make_error(CVN_ERR_IO, (uintptr_t)GetLastError());
      return 0;
    }
    if (data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)
      out->kind = CVN_FS_KIND_LINK;
    else if (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
      out->kind = CVN_FS_KIND_DIR;
    else
      out->kind = CVN_FS_KIND_FILE;
    out->size = out->kind == CVN_FS_KIND_FILE
                    ? (((int64_t)data.nFileSizeHigh << 32) |
                       (int64_t)data.nFileSizeLow)
                    : 0;
    out->mtime = fs_filetime_unix(data.ftLastWriteTime);
    return 1;
  }
}

static int fs_dir_collect(fs_dir_state *d, const char *path, int64_t len,
                          cvn_error *err) {
  wchar_t wpath[CVN_FS_PATH_CHARS];
  wchar_t pattern[CVN_FS_PATH_CHARS + 4];
  WIN32_FIND_DATAW fd;
  HANDLE h;
  size_t n;

  if (!fs_to_wide(path, len, wpath, CVN_FS_PATH_CHARS)) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  {
    DWORD attrs = GetFileAttributesW(wpath);
    if (attrs == INVALID_FILE_ATTRIBUTES) {
      *err = make_error(CVN_ERR_IO, (uintptr_t)GetLastError());
      return 0;
    }
    if (!(attrs & FILE_ATTRIBUTE_DIRECTORY) &&
        !(attrs & FILE_ATTRIBUTE_REPARSE_POINT)) {
      *err = make_error(CVN_ERR_IO, (uintptr_t)ERROR_DIRECTORY);
      return 0;
    }
  }
  n = wcslen(wpath);
  if (n + 3 >= sizeof pattern / sizeof pattern[0]) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  wmemcpy(pattern, wpath, n);
  if (n > 0 && fs_is_sep_w(wpath[n - 1])) {
    pattern[n] = L'*';
    pattern[n + 1] = L'\0';
  } else {
    pattern[n] = L'\\';
    pattern[n + 1] = L'*';
    pattern[n + 2] = L'\0';
  }

  h = FindFirstFileW(pattern, &fd);
  if (h == INVALID_HANDLE_VALUE) {
    DWORD e = GetLastError();
    if (e == ERROR_FILE_NOT_FOUND || e == ERROR_NO_MORE_FILES)
      return 1;
    *err = make_error(CVN_ERR_IO, (uintptr_t)e);
    return 0;
  }

  for (;;) {
    char namebuf[4096];
    int cn;
    int64_t kind;
    int64_t size;
    DWORD e;

    if (wcscmp(fd.cFileName, L".") == 0 ||
        wcscmp(fd.cFileName, L"..") == 0) {
      /* пропускаем */
    } else {
      cn = WideCharToMultiByte(CP_UTF8, 0, fd.cFileName, -1, namebuf,
                               (int)sizeof namebuf, NULL, NULL);
      if (cn <= 0) {
        FindClose(h);
        *err = make_error(CVN_ERR_INVALID, 0);
        return 0;
      }
      if (fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)
        kind = CVN_FS_KIND_LINK;
      else if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
        kind = CVN_FS_KIND_DIR;
      else
        kind = CVN_FS_KIND_FILE;
      size = kind == CVN_FS_KIND_FILE
                 ? (((int64_t)fd.nFileSizeHigh << 32) |
                    (int64_t)fd.nFileSizeLow)
                 : 0;
      if (!fs_dir_append(d, namebuf, (int64_t)cn - 1, kind, size, err)) {
        FindClose(h);
        return 0;
      }
    }

    if (!FindNextFileW(h, &fd)) {
      e = GetLastError();
      if (e != ERROR_NO_MORE_FILES) {
        FindClose(h);
        *err = make_error(CVN_ERR_IO, (uintptr_t)e);
        return 0;
      }
      break;
    }
  }
  FindClose(h);
  return 1;
}

/* --------------------------------------------------------------- POSIX --- */

#else

static int fs_to_cstr(const char *p, int64_t n, char *out, size_t cap) {
  if (n <= 0 || (size_t)n >= cap)
    return 0;
  memcpy(out, p, (size_t)n);
  out[n] = '\0';
  return 1;
}

static int fs_mkdir_one_c(const char *p, int allow_existing, cvn_error *err) {
  int e;
  if (mkdir(p, 0777) == 0)
    return 1;
  e = errno;
  if (allow_existing && e == EEXIST) {
    struct stat st;
    if (stat(p, &st) == 0 && S_ISDIR(st.st_mode))
      return 1;
    e = errno;
  }
  *err = make_error(CVN_ERR_IO, (uintptr_t)e);
  return 0;
}

static int fs_mkdir_impl(char *path, int64_t len, int recursive,
                         cvn_error *err) {
  int64_t i;
  int64_t start = path[0] == '/' ? 1 : 0;

  if (!recursive)
    return fs_mkdir_one_c(path, 0, err);

  for (i = start; i < len; i++) {
    if (path[i] == '/') {
      char saved;
      if (i == start)
        continue;
      saved = path[i];
      path[i] = '\0';
      if (path[0] != '\0' && !fs_mkdir_one_c(path, 1, err))
        return 0;
      path[i] = saved;
    }
  }
  return fs_mkdir_one_c(path, 1, err);
}

static int fs_rmdir_impl(const char *path, int64_t len, cvn_error *err) {
  char cpath[CVN_FS_PATH_CHARS];
  if (!fs_to_cstr(path, len, cpath, CVN_FS_PATH_CHARS)) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  if (rmdir(cpath) != 0) {
    *err = make_error(CVN_ERR_IO, (uintptr_t)errno);
    return 0;
  }
  return 1;
}

static int fs_remove_impl(const char *path, int64_t len, cvn_error *err) {
  char cpath[CVN_FS_PATH_CHARS];
  if (!fs_to_cstr(path, len, cpath, CVN_FS_PATH_CHARS)) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  if (unlink(cpath) != 0) {
    *err = make_error(CVN_ERR_IO, (uintptr_t)errno);
    return 0;
  }
  return 1;
}

static int fs_move_impl(const char *src, int64_t slen, const char *dst,
                        int64_t dlen, cvn_error *err) {
  char csrc[CVN_FS_PATH_CHARS];
  char cdst[CVN_FS_PATH_CHARS];
  struct stat st;
  if (!fs_to_cstr(src, slen, csrc, CVN_FS_PATH_CHARS) ||
      !fs_to_cstr(dst, dlen, cdst, CVN_FS_PATH_CHARS)) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  if (lstat(cdst, &st) == 0) {
    *err = make_error(CVN_ERR_IO, (uintptr_t)EEXIST);
    return 0;
  }
  if (errno != ENOENT) {
    *err = make_error(CVN_ERR_IO, (uintptr_t)errno);
    return 0;
  }
  if (rename(csrc, cdst) != 0) {
    *err = make_error(CVN_ERR_IO, (uintptr_t)errno);
    return 0;
  }
  return 1;
}

static int fs_stat_impl(const char *path, int64_t len, bool follow,
                        fs_stat *out, cvn_error *err) {
  char cpath[CVN_FS_PATH_CHARS];
  struct stat st;
  int rc;
  if (!fs_to_cstr(path, len, cpath, CVN_FS_PATH_CHARS)) {
    *err = make_error(CVN_ERR_INVALID, 0);
    return 0;
  }
  rc = follow ? stat(cpath, &st) : lstat(cpath, &st);
  if (rc != 0) {
    *err = make_error(CVN_ERR_IO, (uintptr_t)errno);
    return 0;
  }
  if (S_ISLNK(st.st_mode))
    out->kind = CVN_FS_KIND_LINK;
  else if (S_ISDIR(st.st_mode))
    out->kind = CVN_FS_KIND_DIR;
  else if (S_ISREG(st.st_mode))
    out->kind = CVN_FS_KIND_FILE;
  else
    out->kind = CVN_FS_KIND_OTHER;
  out->size = out->kind == CVN_FS_KIND_FILE ? (int64_t)st.st_size : 0;
  out->mtime = (int64_t)st.st_mtime;
  return 1;
}

static int fs_dir_collect(fs_dir_state *d, const char *path, int64_t len,
                          cvn_error *err) {
  DIR *dh;
  (void)len;
  dh = opendir(path);
  if (dh == NULL) {
    *err = make_error(CVN_ERR_IO, (uintptr_t)errno);
    return 0;
  }
  for (;;) {
    struct dirent *de;
    char full[CVN_FS_PATH_CHARS];
    size_t dl;
    size_t nl;
    int64_t kind = CVN_FS_KIND_OTHER;
    int64_t size = 0;

    errno = 0;
    de = readdir(dh);
    if (de == NULL) {
      if (errno != 0) {
        *err = make_error(CVN_ERR_IO, (uintptr_t)errno);
        (void)closedir(dh);
        return 0;
      }
      break;
    }
    if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0)
      continue;

    dl = strlen(path);
    nl = strlen(de->d_name);
    if (dl + 1 + nl + 1 > sizeof full)
      continue;
    memcpy(full, path, dl);
    if (dl == 0 || full[dl - 1] != '/')
      full[dl++] = '/';
    memcpy(full + dl, de->d_name, nl);
    full[dl + nl] = '\0';
    {
      struct stat st;
      if (lstat(full, &st) == 0) {
        if (S_ISLNK(st.st_mode))
          kind = CVN_FS_KIND_LINK;
        else if (S_ISDIR(st.st_mode))
          kind = CVN_FS_KIND_DIR;
        else if (S_ISREG(st.st_mode))
          kind = CVN_FS_KIND_FILE;
        size = kind == CVN_FS_KIND_FILE ? (int64_t)st.st_size : 0;
      }
    }
    if (!fs_dir_append(d, de->d_name, (int64_t)nl, kind, size, err)) {
      (void)closedir(dh);
      return 0;
    }
  }
  (void)closedir(dh);
  return 1;
}

#endif

/* ------------------------------------------------------------- публичное --- */

cvn_error cvn_fs_mkdir(cvn_string path, bool recursive) {
  char buf[CVN_FS_PATH_CHARS];
  int64_t n;
  cvn_error e;
  if (!fs_copy_path(path, buf, &n))
    return make_error(CVN_ERR_INVALID, 0);
  if (!fs_mkdir_impl(buf, n, recursive ? 1 : 0, &e))
    return e;
  return make_error(CVN_OK, 0);
}

cvn_error cvn_fs_rmdir(cvn_string path) {
  char buf[CVN_FS_PATH_CHARS];
  int64_t n;
  cvn_error e;
  if (!fs_copy_path(path, buf, &n))
    return make_error(CVN_ERR_INVALID, 0);
  if (!fs_rmdir_impl(buf, n, &e))
    return e;
  return make_error(CVN_OK, 0);
}

cvn_error cvn_fs_remove(cvn_string path) {
  char buf[CVN_FS_PATH_CHARS];
  int64_t n;
  cvn_error e;
  if (!fs_copy_path(path, buf, &n))
    return make_error(CVN_ERR_INVALID, 0);
  if (!fs_remove_impl(buf, n, &e))
    return e;
  return make_error(CVN_OK, 0);
}

cvn_error cvn_fs_move(cvn_string src, cvn_string dst) {
  char sbuf[CVN_FS_PATH_CHARS];
  char dbuf[CVN_FS_PATH_CHARS];
  int64_t sn;
  int64_t dn;
  cvn_error e;
  if (!fs_copy_path(src, sbuf, &sn) || !fs_copy_path(dst, dbuf, &dn))
    return make_error(CVN_ERR_INVALID, 0);
  if (!fs_move_impl(sbuf, sn, dbuf, dn, &e))
    return e;
  return make_error(CVN_OK, 0);
}

cvn_result_ptr cvn_fs_dir_open(cvn_allocator a, cvn_string path) {
  char buf[CVN_FS_PATH_CHARS];
  int64_t n;
  cvn_error e;
  cvn_result_ptr r;
  fs_dir_state *d;

  if (a.vtable == NULL || a.vtable->alloc == NULL)
    return fs_ptr_err(make_error(CVN_ERR_NO_ALLOC, 0));
  if (!fs_copy_path(path, buf, &n))
    return fs_ptr_err(make_error(CVN_ERR_INVALID, 0));

  r = cvn_alloc_zeroed(a, (int64_t)sizeof *d);
  if (r.tag != 0u)
    return r;
  d = (fs_dir_state *)r.u.ok;
  d->a = a;
  if (!fs_dir_collect(d, buf, n, &e)) {
    fs_dir_free_internal(d);
    return fs_ptr_err(e);
  }
  if (d->count > 1)
    qsort(d->ents, (size_t)d->count, sizeof(fs_dir_ent), fs_ent_cmp);
  return fs_ptr_ok(d);
}

cvn_result_string cvn_fs_dir_next(void *state) {
  fs_dir_state *d = (fs_dir_state *)state;
  if (d == NULL) {
    return error_result(make_error(CVN_ERR_INVALID, 0));
  }
  if (d->index >= d->count) {
    return error_result(make_error(CVN_ERR_EOF, 0));
  }
  {
    cvn_result_string r = cvn_str_from_bytes_len(
        d->a, d->ents[d->index].name.ptr, d->ents[d->index].name.len);
    if (r.tag == 0u)
      d->index++;
    return r;
  }
}

int64_t cvn_fs_dir_kind(void *state) {
  fs_dir_state *d = (fs_dir_state *)state;
  if (d == NULL || d->index <= 0)
    return -1;
  return d->ents[d->index - 1].kind;
}

int64_t cvn_fs_dir_size(void *state) {
  fs_dir_state *d = (fs_dir_state *)state;
  if (d == NULL || d->index <= 0)
    return -1;
  return d->ents[d->index - 1].size;
}

int64_t cvn_fs_dir_count(void *state) {
  fs_dir_state *d = (fs_dir_state *)state;
  return d == NULL ? 0 : d->count;
}

void cvn_fs_dir_free(void *state) {
  fs_dir_free_internal((fs_dir_state *)state);
}

static cvn_result_i64 fs_stat_field(cvn_string path, bool follow, int field) {
  char buf[CVN_FS_PATH_CHARS];
  int64_t n;
  cvn_error e;
  fs_stat st;
  if (!fs_copy_path(path, buf, &n))
    return fs_i64_err(make_error(CVN_ERR_INVALID, 0));
  if (!fs_stat_impl(buf, n, follow, &st, &e))
    return fs_i64_err(e);
  if (field == 0)
    return fs_i64_ok(st.kind);
  if (field == 1)
    return fs_i64_ok(st.size);
  return fs_i64_ok(st.mtime);
}

cvn_result_i64 cvn_fs_stat_kind(cvn_string path, bool follow) {
  return fs_stat_field(path, follow, 0);
}

cvn_result_i64 cvn_fs_stat_size(cvn_string path, bool follow) {
  return fs_stat_field(path, follow, 1);
}

cvn_result_i64 cvn_fs_stat_mtime(cvn_string path, bool follow) {
  return fs_stat_field(path, follow, 2);
}

cvn_result_string cvn_fs_path_join(cvn_allocator a, cvn_string base,
                                   cvn_string name) {
  cvn_result_string r1;
  cvn_result_string r2;
  cvn_string sep;
  char last;

  if (a.vtable == NULL || a.vtable->alloc == NULL)
    return error_result(make_error(CVN_ERR_NO_ALLOC, 0));
  if (base.len < 0 || name.len < 0)
    return error_result(make_error(CVN_ERR_INVALID, 0));
  if (base.len > 0 && base.ptr == NULL)
    return error_result(make_error(CVN_ERR_INVALID, 0));
  if (name.len > 0 && name.ptr == NULL)
    return error_result(make_error(CVN_ERR_INVALID, 0));
  if (base.len == 0)
    return cvn_str_from_bytes_len(a, name.ptr, name.len);
  if (name.len == 0)
    return cvn_str_from_bytes_len(a, base.ptr, base.len);

  last = base.ptr[base.len - 1];
  if (fs_is_sep(last))
    return cvn_str_concat(a, base, name);

#ifdef _WIN32
  sep = fs_lit("\\");
#else
  sep = fs_lit("/");
#endif
  r1 = cvn_str_concat(a, base, sep);
  if (r1.tag != 0u)
    return r1;
  r2 = cvn_str_concat(a, r1.u.ok, name);
  cvn_str_destroy(&r1.u.ok);
  return r2;
}

cvn_result_string cvn_fs_path_base(cvn_allocator a, cvn_string path) {
  int64_t n;
  int64_t start;

  if (a.vtable == NULL || a.vtable->alloc == NULL)
    return error_result(make_error(CVN_ERR_NO_ALLOC, 0));
  if (path.len < 0 || (path.len > 0 && path.ptr == NULL))
    return error_result(make_error(CVN_ERR_INVALID, 0));
  if (path.len == 0)
    return cvn_str_from_bytes_len(a, "", 0);

  n = path.len;
  while (n > 0 && fs_is_sep(path.ptr[n - 1]))
    n--;
  if (n == 0)
    return cvn_str_from_bytes_len(a, "", 0);
#ifdef _WIN32
  if (n == 2 && path.ptr[1] == ':' && fs_is_drive_letter(path.ptr[0]))
    return cvn_str_from_bytes_len(a, "", 0);
#endif
  start = n;
  while (start > 0 && !fs_is_sep(path.ptr[start - 1]))
    start--;
  return cvn_str_from_bytes_len(a, path.ptr + start, n - start);
}
