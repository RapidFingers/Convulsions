#ifndef CVN_DOMAIN_CONFIG_TOML_H
#define CVN_DOMAIN_CONFIG_TOML_H
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static inline const char *domain_cfg_path(const char *def) {
  const char *p = getenv("CVN_DOMAIN_CONFIG");
  return (p != NULL && p[0] != '\0') ? p : def;
}
static inline int domain_cfg_int(const char *path, const char *key, int def) {
  FILE *f;
  char line[512];
  size_t klen;
  int result = def;
  if (path == NULL || key == NULL) return def;
  f = fopen(path, "rb");
  if (f == NULL) return def;
  klen = strlen(key);
  while (fgets(line, sizeof line, f) != NULL) {
    char *p = line;
    while (*p == ' ' || *p == '\t') p++;
    if (strncmp(p, key, klen) == 0) {
      char *q = p + klen;
      while (*q == ' ' || *q == '\t') q++;
      if (*q == '=') {
        q++;
        while (*q == ' ' || *q == '\t') q++;
        if (*q == '"' || *q == '\'') q++;
        result = atoi(q);
        break;
      }
    }
  }
  fclose(f);
  return result;
}
static inline int domain_cfg_log(int workers, int io) {
  printf("domains: workers=%d io=%d\n", workers, io);
  fflush(stdout);
  return 0;
}
#endif
